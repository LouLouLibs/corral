(* Agent skills shipped with corral (skills/ in the repo). The cage gets
   the inside skill of its backend, staged in /etc/corral/skills and
   installed by init.sh into every agent's skills dir. *)

let inside (b : Render.backend) =
  match b with
  | Render.Apptainer -> ("corral-inside-apptainer", Skills_data.inside_apptainer)
  | Render.Docker -> ("corral-inside-docker", Skills_data.inside_docker)
  | Render.Microvm -> ("corral-inside-microvm", Skills_data.inside_microvm)

let staged_dir = Apptainer.etc ^ "/skills"
